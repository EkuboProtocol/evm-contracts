// SPDX-License-Identifier: ekubo-license-v1.eth
pragma solidity =0.8.33;

import {Test, Vm} from "forge-std/Test.sol";
import {ICore} from "../src/interfaces/ICore.sol";
import {ILimitOrders} from "../src/interfaces/ILimitOrders.sol";
import {BaseLocker} from "../src/base/BaseLocker.sol";
import {CoreLib} from "../src/libraries/CoreLib.sol";
import {FlashAccountantLib} from "../src/libraries/FlashAccountantLib.sol";
import {LimitOrdersLib} from "../src/libraries/LimitOrdersLib.sol";
import {LimitOrdersStorageLayout} from "../src/libraries/LimitOrdersStorageLayout.sol";
import {NATIVE_TOKEN_ADDRESS} from "../src/math/constants.sol";
import {MIN_LEVEL, MAX_LEVEL} from "../src/math/levels.sol";
import {PoolBalanceUpdate} from "../src/types/poolBalanceUpdate.sol";
import {TakeParameters, createTakeParameters} from "../src/types/takeParameters.sol";
import {SetParameters, createSetParameters} from "../src/types/setParameters.sol";
import {LevelHead} from "../src/types/levelHead.sol";
import {LimitOrderState} from "../src/types/limitOrderState.sol";
import {Bitmap} from "../src/types/bitmap.sol";
import {SafeTransferLib} from "solady/utils/SafeTransferLib.sol";
import {LimitOrdersModel} from "./LimitOrdersModel.sol";

/// @notice A locker that makes and takes on the book with its own tokens
contract LimitOrdersActor is BaseLocker {
    using LimitOrdersLib for *;
    using FlashAccountantLib for *;

    ICore private immutable CORE;
    ILimitOrders private immutable LIMIT_ORDERS;

    /// @notice The gas used by the last Core#forward call, measured from inside the lock
    uint256 public lastForwardGas;

    constructor(ICore core, ILimitOrders limitOrders) BaseLocker(core) {
        CORE = core;
        LIMIT_ORDERS = limitOrders;
    }

    receive() external payable {}

    function take(address token0, address token1, TakeParameters params) external returns (PoolBalanceUpdate update) {
        update = abi.decode(lock(abi.encode(token0, token1, false, abi.encodePacked(params))), (PoolBalanceUpdate));
    }

    function set(address token0, address token1, bytes32 salt, SetParameters params)
        external
        returns (PoolBalanceUpdate update)
    {
        update = setBatch(token0, token1, LimitOrdersLib.encodeOperation(salt, params));
    }

    function setBatch(address token0, address token1, bytes memory operations)
        public
        returns (PoolBalanceUpdate update)
    {
        update = abi.decode(lock(abi.encode(token0, token1, false, operations)), (PoolBalanceUpdate));
    }

    /// @notice Forwards an arbitrary payload after the two tokens and settles nothing
    function forwardRaw(bytes memory payload) external returns (bytes memory result) {
        result = lock(abi.encode(address(0), address(0), true, payload));
    }

    function handleLockData(uint256, bytes memory data) internal override returns (bytes memory result) {
        (address token0, address token1, bool raw, bytes memory payload) =
            abi.decode(data, (address, address, bool, bytes));

        if (raw) return ACCOUNTANT.forward(address(LIMIT_ORDERS), payload);

        PoolBalanceUpdate update;
        uint256 gasBefore = gasleft();
        if (payload.length == 32) {
            update = CORE.take(LIMIT_ORDERS, token0, token1, TakeParameters.wrap(bytes32(payload)));
        } else {
            update = CORE.setBatch(LIMIT_ORDERS, token0, token1, payload);
        }
        lastForwardGas = gasBefore - gasleft();

        _settle(token0, update.delta0());
        _settle(token1, update.delta1());

        result = abi.encode(update);
    }

    function _settle(address token, int128 delta) private {
        if (delta > 0) {
            if (token == NATIVE_TOKEN_ADDRESS) {
                SafeTransferLib.safeTransferETH(address(ACCOUNTANT), uint128(delta));
            } else {
                ACCOUNTANT.pay(token, uint128(delta));
            }
        } else if (delta < 0) {
            ACCOUNTANT.withdraw(token, address(this), uint128(uint256(-int256(delta))));
        }
    }
}

/// @notice Drives one book with random maker and taker actions and checks every step against the reference model
contract LimitOrdersHandler is Test {
    using CoreLib for *;
    using LimitOrdersLib for *;

    ICore public immutable core;
    ILimitOrders public immutable limitOrders;
    LimitOrdersModel public immutable model;
    address public immutable token0;
    address public immutable token1;

    LimitOrdersActor[] public actors;

    int24[] levelChoices;
    uint256[] sizeChoices;

    uint256 constant SALT_COUNT = 3;

    /// @dev Counters that show which paths a run reached
    uint256 public takes;
    uint256 public sets;
    uint256 public overflows;

    constructor(
        ICore _core,
        ILimitOrders _limitOrders,
        address _token0,
        address _token1,
        LimitOrdersActor[] memory _actors
    ) {
        core = _core;
        limitOrders = _limitOrders;
        token0 = _token0;
        token1 = _token1;
        model = new LimitOrdersModel();
        for (uint256 i = 0; i < _actors.length; i++) {
            actors.push(_actors[i]);
        }

        // both ends of the level range, levels whose price is near the largest amount that fits, and levels
        // around the bitmap word boundaries at 0 and 256
        levelChoices = [
            MIN_LEVEL,
            int24(-880000),
            int24(-257),
            int24(-256),
            int24(-3),
            int24(-1),
            int24(0),
            int24(1),
            int24(2),
            int24(255),
            int24(256),
            int24(880000),
            MAX_LEVEL
        ];
        sizeChoices = [uint256(1), 1, 2, 3, 5, 1000, 1e18, 1 << 100];
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _level(uint256 seed) private view returns (int24) {
        return levelChoices[seed % levelChoices.length];
    }

    function _size(uint256 seed) private view returns (uint256) {
        // one in four sizes is uniformly random, and one in eight operations cancels
        if (seed % 8 == 0) return 0;
        if (seed % 4 == 1) return bound(seed >> 8, 1, 1 << 100);
        return sizeChoices[(seed >> 8) % sizeChoices.length];
    }

    /// @notice One maker operation
    function set(uint256 actorSeed, uint256 saltSeed, bool isToken1, uint256 levelSeed, uint256 sizeSeed) external {
        bytes32[] memory salts = new bytes32[](1);
        SetParameters[] memory params = new SetParameters[](1);
        salts[0] = bytes32(saltSeed % SALT_COUNT);
        params[0] = createSetParameters(isToken1, _level(levelSeed), uint112(_size(sizeSeed)));
        _setBatch(actors[actorSeed % actors.length], salts, params);
    }

    /// @notice Two to four maker operations of one actor, netted in one call
    function setBatch(uint256 actorSeed, uint256 seed) external {
        uint256 n = 2 + seed % 3;
        bytes32[] memory salts = new bytes32[](n);
        SetParameters[] memory params = new SetParameters[](n);
        for (uint256 i = 0; i < n; i++) {
            seed = uint256(keccak256(abi.encode(seed)));
            salts[i] = bytes32(seed % SALT_COUNT);
            params[i] = createSetParameters((seed >> 8) & 1 == 1, _level(seed >> 16), uint112(_size(seed >> 32)));
        }
        _setBatch(actors[actorSeed % actors.length], salts, params);
    }

    /// @notice One maker operation with explicit arguments, for runs that want a different distribution
    function dustSet(LimitOrdersActor actor, bytes32 salt, bool isToken1, int24 level, uint256 size) external {
        bytes32[] memory salts = new bytes32[](1);
        SetParameters[] memory params = new SetParameters[](1);
        salts[0] = salt;
        params[0] = createSetParameters(isToken1, level, uint112(size));
        _setBatch(actor, salts, params);
    }

    /// @notice One take over the levels -1 through 1 with an explicit amount
    function dustTake(LimitOrdersActor actor, int128 amount, bool isToken1) external {
        bool increasing = (amount < 0) != isToken1;
        _take(actor, amount, isToken1, increasing ? int24(-1) : int24(1), increasing ? int24(1) : int24(-1));
    }

    /// @notice Reduces an existing order by a random amount at the level it rests at
    function reduce(uint256 actorSeed, uint256 saltSeed, bool isToken1, uint256 amountSeed) external {
        LimitOrdersActor actor = actors[actorSeed % actors.length];
        bytes32 salt = bytes32(saltSeed % SALT_COUNT);
        (int24 level, uint256 unfilled,) = model.orderInfo(address(actor), salt, isToken1);
        if (unfilled == 0) return;

        bytes32[] memory salts = new bytes32[](1);
        SetParameters[] memory params = new SetParameters[](1);
        salts[0] = salt;
        params[0] = createSetParameters(isToken1, level, uint112(bound(amountSeed, 1, unfilled)));
        _setBatch(actor, salts, params);
    }

    function _setBatch(LimitOrdersActor actor, bytes32[] memory salts, SetParameters[] memory params) private {
        uint256[] memory unfilledBefore = _unfilled();
        uint256 keysBefore = model.orderKeyCount();

        bytes memory operations;
        int256 delta0;
        int256 delta1;
        // each operation on an existing order can forfeit dust that raises another order's unfilled size by 1
        uint256 exits;

        uint256 snapshot = vm.snapshotState();
        for (uint256 i = 0; i < salts.length; i++) {
            operations = bytes.concat(operations, LimitOrdersLib.encodeOperation(salts[i], params[i]));
            (bool isToken1, int24 level, uint112 size) = params[i].parse();

            (,, uint256 sizeBefore) = model.orders(model.toKey(address(actor), salts[i], isToken1));
            if (sizeBefore != 0) exits++;

            (int256 sellDelta, uint256 proceeds) = model.set(address(actor), salts[i], isToken1, level, size);
            if (isToken1) {
                delta1 += sellDelta;
                delta0 -= int256(proceeds);
            } else {
                delta0 += sellDelta;
                delta1 -= int256(proceeds);
            }
        }
        model.settle(delta0, delta1);

        if (model.overflowed()) {
            vm.revertToState(snapshot);
            overflows++;
            try actor.setBatch(token0, token1, operations) {
                assertTrue(false, "the model overflowed but the contract did not revert");
            } catch {}
            return;
        }

        vm.recordLogs();
        PoolBalanceUpdate update = actor.setBatch(token0, token1, operations);
        sets++;

        assertEq(update.delta0(), delta0, "set delta0");
        assertEq(update.delta1(), delta1, "set delta1");
        _assertLastLog(abi.encodePacked(address(actor), token0, token1, operations));

        // irreversibility: no other order gains more unfilled size than the dust of the exits
        uint256[] memory unfilledAfter = _unfilled();
        for (uint256 i = 0; i < keysBefore; i++) {
            (address owner, bytes32 salt, bool isToken1) = model.orderKeys(i);
            bool acted;
            for (uint256 j = 0; j < salts.length; j++) {
                if (owner == address(actor) && salt == salts[j] && isToken1 == params[j].isToken1()) acted = true;
            }
            if (!acted) assertLe(unfilledAfter[i], unfilledBefore[i] + exits, "another maker's set raised unfilled");
        }

        checkAll();
    }

    /// @notice One take over a random window
    function take(
        uint256 actorSeed,
        uint256 amountSeed,
        bool isExactOut,
        bool isToken1,
        uint256 startSeed,
        uint256 limitSeed,
        bool nudge
    ) external {
        LimitOrdersActor actor = actors[actorSeed % actors.length];

        uint256 magnitude;
        if (amountSeed % 4 == 0) magnitude = bound(amountSeed >> 8, 1, uint256(uint128(type(int128).max)));
        else if (amountSeed % 4 == 1) magnitude = bound(amountSeed >> 8, 1, 1 << 100);
        else magnitude = sizeChoices[(amountSeed >> 8) % sizeChoices.length];
        int128 amount = isExactOut ? -int128(uint128(magnitude)) : int128(uint128(magnitude));

        int24 startLevel = _level(startSeed);
        int24 limitLevel = _level(limitSeed);
        // usually take in the direction that makes a nonempty window
        bool increasing = isExactOut != isToken1;
        if (limitSeed % 8 != 0 && (increasing ? startLevel > limitLevel : startLevel < limitLevel)) {
            (startLevel, limitLevel) = (limitLevel, startLevel);
        }
        // and sometimes end the window one level short of a chosen level
        if (nudge && limitLevel != MIN_LEVEL && limitLevel != MAX_LEVEL) {
            limitLevel += increasing ? int24(-1) : int24(1);
        }

        _take(actor, amount, isToken1, startLevel, limitLevel);
    }

    function _take(LimitOrdersActor actor, int128 amount, bool isToken1, int24 startLevel, int24 limitLevel) private {
        bool isExactOut = amount < 0;
        uint256 magnitude = isExactOut ? uint256(-int256(amount)) : uint256(int256(amount));
        TakeParameters params = createTakeParameters(amount, isToken1, startLevel, limitLevel);

        uint256[] memory unfilledBefore = _unfilled();

        uint256 snapshot = vm.snapshotState();
        (int256 delta0, int256 delta1) = model.take(amount, isToken1, startLevel, limitLevel);
        model.settle(delta0, delta1);

        if (model.overflowed()) {
            vm.revertToState(snapshot);
            overflows++;
            try actor.take(token0, token1, params) {
                assertTrue(false, "the model overflowed but the contract did not revert");
            } catch {}
            return;
        }

        vm.recordLogs();
        PoolBalanceUpdate update = actor.take(token0, token1, params);
        takes++;

        assertEq(update.delta0(), delta0, "take delta0");
        assertEq(update.delta1(), delta1, "take delta1");

        if (PoolBalanceUpdate.unwrap(update) != bytes32(0)) {
            _assertLastLog(abi.encodePacked(token0, token1, params, update));
        } else {
            _assertNoLog();
        }

        // a take is never larger than asked, and consumes an exact input in full unless the window ran out
        if (isExactOut) {
            assertLe(-(isToken1 ? delta1 : delta0), int256(magnitude), "exact output exceeded");
        } else {
            assertLe(isToken1 ? delta1 : delta0, int256(magnitude), "exact input exceeded");
        }

        // irreversibility: a take never raises the unfilled size of any order
        uint256[] memory unfilledAfter = _unfilled();
        for (uint256 i = 0; i < unfilledBefore.length; i++) {
            assertLe(unfilledAfter[i], unfilledBefore[i], "a take raised unfilled");
        }

        checkAll();
    }

    /// @notice Cancels every order, which must succeed and leave every level empty
    function exitAll() external {
        uint256 n = model.orderKeyCount();
        for (uint256 i = 0; i < n; i++) {
            (address owner, bytes32 salt, bool isToken1) = model.orderKeys(i);
            (int24 level, uint256 unfilled, uint256 proceeds) = model.orderInfo(owner, salt, isToken1);

            if (proceeds > uint256(uint128(type(int128).max))) {
                // proceeds beyond the supported amount range cannot be paid out in one operation
                vm.expectRevert(ILimitOrders.AmountOverflow.selector);
                LimitOrdersActor(payable(owner)).set(token0, token1, salt, createSetParameters(isToken1, level, 0));
                continue;
            }

            (int256 sellDelta, uint256 paid) = model.set(owner, salt, isToken1, level, 0);
            assertEq(uint256(-sellDelta), unfilled, "model refund");
            assertEq(paid, proceeds, "model proceeds");
            (int256 delta0, int256 delta1) = isToken1 ? (-int256(paid), sellDelta) : (sellDelta, -int256(paid));
            model.settle(delta0, delta1);

            PoolBalanceUpdate update =
                LimitOrdersActor(payable(owner)).set(token0, token1, salt, createSetParameters(isToken1, level, 0));
            assertEq(update.delta0(), delta0, "exit delta0");
            assertEq(update.delta1(), delta1, "exit delta1");
        }

        checkAll();
    }

    /// @dev The unfilled size of every order the model has seen, read from the contract
    function _unfilled() private view returns (uint256[] memory unfilled) {
        uint256 n = model.orderKeyCount();
        unfilled = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            (address owner, bytes32 salt, bool isToken1) = model.orderKeys(i);
            (, unfilled[i],) = limitOrders.orderInfo(owner, salt, token0, token1, isToken1);
        }
    }

    function _assertLastLog(bytes memory expected) private {
        // the only log without topics is the book's own
        (bool found, bytes memory data) = _bookLog();
        assertTrue(found, "no log");
        assertEq(data, expected, "log data");
    }

    function _assertNoLog() private {
        (bool found,) = _bookLog();
        assertFalse(found, "unexpected log");
    }

    function _bookLog() private returns (bool found, bytes memory data) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(limitOrders)) {
                assertFalse(found, "more than one log");
                assertEq(logs[i].topics.length, 0, "log has topics");
                (found, data) = (true, logs[i].data);
            }
        }
    }

    /// @notice Compares every level, order, bitmap word and balance of the contract to the model
    function checkAll() public view {
        // the saved balances are exactly what the model holds, and the model holds at least what it owes
        (uint128 saved0, uint128 saved1) = core.savedBalances(address(limitOrders), token0, token1, bytes32(0));
        assertEq(saved0, model.balance0(), "saved balance of token0");
        assertEq(saved1, model.balance1(), "saved balance of token1");
        model.check();

        uint256 levelCount = model.knownLevelCount();
        for (uint256 s = 0; s < 2; s++) {
            bool isToken1 = s == 1;
            for (uint256 i = 0; i < levelCount; i++) {
                int24 level = model.knownLevels(i);
                (uint256 cohort, uint256 total, uint256 remaining, uint256 queued) = model.levels(isToken1, level);
                (LevelHead head, uint112 queuedActual) = limitOrders.levelState(token0, token1, isToken1, level);

                assertEq(head.cohort(), cohort, "cohort");
                assertEq(head.total(), total, "total");
                assertEq(head.remaining(), remaining, "remaining");
                assertEq(queuedActual, queued, "queued");
                assertEq(head.hasQueued(), queued != 0, "hasQueued");

                // the bitmap bit is set iff the level has remaining size
                uint256 index = LimitOrdersStorageLayout.levelIndex(level);
                Bitmap bitmap = limitOrders.levelBitmap(token0, token1, isToken1, index >> 8);
                assertEq(bitmap.isSet(uint8(index)), remaining != 0, "bitmap bit");
            }

            // no bit is set for a level the model does not know
            for (uint256 i = 0; i < levelCount; i++) {
                uint256 word = LimitOrdersStorageLayout.levelIndex(model.knownLevels(i)) >> 8;
                uint256 expected;
                for (uint256 j = 0; j < levelCount; j++) {
                    uint256 index = LimitOrdersStorageLayout.levelIndex(model.knownLevels(j));
                    (,, uint256 remaining,) = model.levels(isToken1, model.knownLevels(j));
                    if (index >> 8 == word && remaining != 0) expected |= 1 << (index & 0xff);
                }
                assertEq(
                    Bitmap.unwrap(limitOrders.levelBitmap(token0, token1, isToken1, word)), expected, "bitmap word"
                );
            }
        }

        uint256 n = model.orderKeyCount();
        for (uint256 i = 0; i < n; i++) {
            (address owner, bytes32 salt, bool isToken1) = model.orderKeys(i);

            (uint256 cohort, int24 level, uint256 size) = model.orders(model.toKey(owner, salt, isToken1));
            LimitOrderState state = limitOrders.orderState(owner, salt, token0, token1, isToken1);
            assertEq(state.cohort(), cohort, "order cohort");
            assertEq(state.level(), level, "order level");
            assertEq(state.size(), size, "order size");
            if (size == 0) assertEq(LimitOrderState.unwrap(state), bytes32(0), "empty order is the zero word");

            (int24 infoLevel, uint256 unfilled, uint256 proceeds) = model.orderInfo(owner, salt, isToken1);
            (int24 actualLevel, uint112 actualUnfilled, uint256 actualProceeds) =
                limitOrders.orderInfo(owner, salt, token0, token1, isToken1);
            assertEq(actualLevel, infoLevel, "info level");
            assertEq(actualUnfilled, unfilled, "info unfilled");
            assertEq(actualProceeds, proceeds, "info proceeds");
        }
    }
}
